# DR: restarts and the loss of two servers. Sourced by hack/e2e.sh when E2E_ONLY=DR (own cluster and install; destructive).
#   1 a rolling restart of all four servers, one after the other, under continuous writes and reads: how many requests fail
#     (once with the client's retries off, once with its defaults)
#   2 two servers gone at the same time and back WITH their volumes (graceful, then forced, as in a node upgrade or a power cut):
#     when do reads and writes return, without any manual step
#   3 two servers lose their volumes: which steps bring the set back (waiting, the heal command, a restart of all four, restoring
#     the drive identity files), and which do not; if none does, the only way back is a restore from another copy
sec "DR: rolling restart, two servers gone, two volumes lost"
shards() { K -n $NS exec -c rustfs rustfs-$1 -- sh -c 'find /data/pam-recordings /data/audit-export -name xl.meta 2>/dev/null | wc -l' 2>/dev/null | tr -d ' \r\n'; }
READ_OK() { K -n $NS_A exec c-reader -- sh -c "AWS_MAX_ATTEMPTS=1 aws s3api get-object --bucket pam-recordings --key dr/base /tmp/rd >/dev/null 2>&1" >/dev/null 2>&1; }
WRITE_OK() { K -n $NS_A exec c-recorder -- sh -c "AWS_MAX_ATTEMPTS=1 aws s3api put-object --bucket pam-recordings --key dr/probe-$RANDOM --body /etc/hostname >/dev/null 2>&1" >/dev/null 2>&1; }
# the writer: a loop in the recorder pod, one PUT and one GET about every 0.3 s; AWS_MAX_ATTEMPTS decides whether the client retries
start_loop() { # attempts tag
  K -n $NS_A exec c-recorder -- sh -c "rm -f /tmp/stop /tmp/loop.$2; cat > /tmp/loop.sh <<'L'
i=0; ok=0; bad=0; gbad=0
while [ ! -f /tmp/stop ]; do
  i=\$((i+1)); t=\$(date +%s)
  if AWS_MAX_ATTEMPTS=$1 aws s3api put-object --bucket pam-recordings --key dr/$2/\$i --body /etc/hostname >/tmp/lerr 2>&1; then ok=\$((ok+1)); echo \"\$t PUT \$i ok\" >> /tmp/loop.$2; else bad=\$((bad+1)); echo \"\$t PUT \$i FAIL \$(tr -d '\\n' </tmp/lerr | cut -c1-110)\" >> /tmp/loop.$2; fi
  if ! AWS_MAX_ATTEMPTS=$1 aws s3api get-object --bucket pam-recordings --key dr/base /tmp/lg >/tmp/lerr 2>&1; then gbad=\$((gbad+1)); echo \"\$t GET FAIL \$(tr -d '\\n' </tmp/lerr | cut -c1-110)\" >> /tmp/loop.$2; fi
  sleep 0.3
done
echo \"END puts=\$i ok=\$ok bad=\$bad getbad=\$gbad\" >> /tmp/loop.$2
L
nohup sh /tmp/loop.sh >/dev/null 2>&1 &" >/dev/null 2>&1
}
stop_loop() { # tag: asks the loop to stop and waits until it has written its END line (up to 90 s)
  K -n $NS_A exec c-recorder -- sh -c "touch /tmp/stop" >/dev/null 2>&1
  local i; for i in $(seq 1 45); do K -n $NS_A exec c-recorder -- grep -q '^END' /tmp/loop.$1 2>/dev/null && return 0; sleep 2; done; return 1
}
uids() { K -n $NS get pods -l app.kubernetes.io/name=rustfs -o jsonpath='{range .items[*]}{.metadata.name}={.metadata.uid}{"\n"}{end}' 2>/dev/null | sort; }

# ---- baseline
as recorder s3api put-object --bucket pam-recordings --key dr/base --body /etc/hostname
[ $RC = 0 ] && record DR "baseline object written" PASS ok || fatal DR "baseline" "$OUT"
for i in 1 2 3 4 5 6; do as recorder s3api put-object --bucket pam-recordings --key dr/o$i --body /etc/hostname >/dev/null; done
BASE_SHARDS=$(shards 0)
[ "${BASE_SHARDS:-0}" -ge 7 ] 2>/dev/null && record DR "control: metadata files on server 0" PASS "$BASE_SHARDS" || fatal DR "layout" "server 0 has '$BASE_SHARDS' metadata files"

# ---- 1 rolling restart under load
for mode in "1 raw (client retries off)" "5 default (client default retries)"; do
  att=${mode%% *}; tag=roll$att
  log "DR: rolling restart under load, AWS_MAX_ATTEMPTS=$att"
  U0=$(uids); start_loop $att $tag; sleep 10
  T0=$(date +%s)
  K -n $NS rollout restart sts/rustfs >/dev/null 2>&1
  # done when all four pods have a new uid and are Ready (rollout status alone can answer before the controller has started)
  rs=timeout; for i in $(seq 1 300); do U1=$(uids); same=$(comm -12 <(echo "$U0") <(echo "$U1") | wc -l | tr -d ' '); [ "$same" = 0 ] && [ "$(K -n $NS get sts rustfs -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 4 ] && { rs=ok; break; }; sleep 3; done
  RESTART_SECS=$(( $(date +%s) - T0 ))
  sleep 20; stop_loop $tag
  K -n $NS_A exec c-recorder -- cat /tmp/loop.$tag > "$WORK/dr-$tag.txt" 2>&1
  endl=$(grep '^END' "$WORK/dr-$tag.txt" | tail -1)
  puts=$(grep -c ' PUT .* ok$' "$WORK/dr-$tag.txt"); pbad=$(grep -c ' PUT .* FAIL' "$WORK/dr-$tag.txt"); gbad=$(grep -c ' GET FAIL' "$WORK/dr-$tag.txt")
  [ "$rs" = ok ] && [ "$puts" -gt 50 ] && record DR "control: all four servers were replaced, one after the other, in ${RESTART_SECS}s with the loop running ($puts successful PUTs)" PASS "$endl" || record DR "control: the loop ran through the rolling restart" INSTR "rollout=$rs puts=$puts $endl"
  record DR "rolling restart of 4 servers under load, AWS_MAX_ATTEMPTS=$att ($mode): failed requests" INFO "PUT ok=$puts failed=$pbad, GET failed=$gbad; first failures: $(grep -E 'FAIL' "$WORK/dr-$tag.txt" | head -3 | cut -c1-150 | tr '\n' '|')"
  [ "$pbad" = 0 ] && [ "$gbad" = 0 ] && record DR "rolling restart, $mode: no request failed" PASS "$puts PUTs" || record DR "rolling restart, $mode: requests failed" INFO "$pbad PUT and $gbad GET failures"
  # every acknowledged write exists exactly once
  n=$(rc_root ls "s/pam-recordings/dr/$tag/" --recursive --json 2>/dev/null | jq -r '.items | length' 2>/dev/null)
  [ -n "$n" ] && [ "$n" -ge "$puts" ] && record DR "rolling restart, $mode: every acknowledged PUT is in the bucket ($n objects listed, $puts acknowledged)" PASS ok || record DR "rolling restart, $mode: every acknowledged PUT is in the bucket" FAIL "listed=$n acknowledged=$puts"
  K -n $NS_A exec c-recorder -- rm -f /tmp/stop
  wait_ready 300s >/dev/null 2>&1
done
sleep 20

# ---- 2 two servers gone at the same time and back with their volumes
for how in graceful forced; do
  log "DR: servers 1 and 2 deleted at the same time ($how), volumes kept"
  if [ $how = forced ]; then K -n $NS delete pod rustfs-1 rustfs-2 --force --grace-period=0 --wait=false >/dev/null 2>&1; else K -n $NS delete pod rustfs-1 rustfs-2 --wait=false >/dev/null 2>&1; fi
  T0=$SECONDS; rd=-1; wr=-1; rdy=-1
  while [ $((SECONDS - T0)) -lt 420 ]; do
    [ $rd -lt 0 ] && READ_OK && rd=$((SECONDS - T0))
    [ $wr -lt 0 ] && WRITE_OK && wr=$((SECONDS - T0))
    [ $rdy -lt 0 ] && [ "$(K -n $NS get sts rustfs -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 4 ] && rdy=$((SECONDS - T0))
    [ $rd -ge 0 ] && [ $wr -ge 0 ] && [ $rdy -ge 0 ] && break; sleep 2
  done
  record DR "two servers deleted at once ($how), volumes kept: seconds until a read works / a write works / 4 pods Ready (-1 = not within 420 s)" INFO "read=$rd write=$wr ready=$rdy"
  [ $rd -ge 0 ] && [ $wr -ge 0 ] && [ $rdy -ge 0 ] && record DR "two servers deleted at once ($how), volumes kept: the store returns by itself" PASS "read ${rd}s, write ${wr}s, 4 Ready ${rdy}s" || record DR "two servers deleted at once ($how), volumes kept: the store returns by itself" FAIL "read=$rd write=$wr ready=$rdy"
  as reader s3api get-object --bucket pam-recordings --key dr/base /tmp/rd; [ $RC = 0 ] && record DR "after the return ($how): the baseline object reads" PASS ok || record DR "after the return ($how): the baseline object reads" FAIL "$OUT"
  sleep 30
done
cnt=$(rc_root ls s/pam-recordings/dr/ --recursive --json 2>/dev/null | jq -r '.items | length' 2>/dev/null)
record DR "objects listed under dr/ after the restarts" INFO "$cnt"

# ---- 3 two volumes lost
log "DR: the volumes of servers 1 and 2 are lost"
sh_before=$(shards 0)
for p in 1 2; do K -n $NS exec -c rustfs rustfs-$p -- sh -c 'cat /data/.rustfs.sys/format.json 2>/dev/null' > "$WORK/format-$p.json"; done
K -n $NS exec -c rustfs rustfs-0 -- sh -c 'cat /data/.rustfs.sys/format.json' > "$WORK/format-0.json" 2>/dev/null
K -n $NS exec -c rustfs rustfs-3 -- sh -c 'cat /data/.rustfs.sys/format.json' > "$WORK/format-3.json" 2>/dev/null
record DR "drive identity file (format.json) of server 0, keys only" INFO "$(jq -c 'paths(scalars) | map(tostring) | join(".")' "$WORK/format-0.json" 2>/dev/null | head -12 | tr '\n' ' ' | cut -c1-300)"
for t in 1 2 3; do for p in 1 2; do K -n $NS exec -c rustfs rustfs-$p -- sh -c 'find /data -mindepth 1 -maxdepth 1 -exec rm -rf {} +' >/dev/null 2>&1; done; w1=$(shards 1); w2=$(shards 2); [ "$w1" = 0 ] && [ "$w2" = 0 ] && break; done
{ [ "$w1" = 0 ] && [ "$w2" = 0 ]; } && record DR "control: the data of servers 1 and 2 is gone" PASS "0 0 (was $sh_before)" || record DR "control: the data of servers 1 and 2 is gone" INSTR "$w1 $w2"
K -n $NS delete pod rustfs-1 rustfs-2 --wait=true >/dev/null 2>&1
broken() { ! { READ_OK && WRITE_OK && [ "$(K -n $NS get sts rustfs -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 4 ]; }; }
attempt() { # label seconds: waits up to the seconds for a full return
  local end=$((SECONDS + $2))
  while [ $SECONDS -lt $end ]; do broken || { record DR "volumes of 2 servers lost: recovered after: $1" INFO "yes, within $(( $2 - (end - SECONDS) )) s"; RECOVERED="$1"; return 0; }; sleep 5; done
  READ_OK && r=read-ok || r=read-FAILS; WRITE_OK && w=write-ok || w=write-FAILS
  record DR "volumes of 2 servers lost: after: $1" INFO "not recovered: $r $w ($(K -n $NS get pods -l app.kubernetes.io/name=rustfs --no-headers | awk '{print $1,$2,$3}' | tr '\n' '|'))"; return 1
}
RECOVERED=""
if broken; then record DR "control: with 2 volumes lost the store is broken (a read, a write and 4 Ready pods are not all there)" PASS "$(K -n $NS get pods -l app.kubernetes.io/name=rustfs --no-headers | awk '{print $1,$2,$3}' | tr '\n' '|')"
else record DR "control: with 2 volumes lost the store is broken" INFO "it was not broken: no recovery step is needed in this run"; RECOVERED="nothing"; fi
[ -z "$RECOVERED" ] && attempt "waiting 150 s" 150
if [ -z "$RECOVERED" ]; then o=$(rc_root admin heal start s 2>&1 | tr '\n' ' ' | cut -c1-200); record DR "step: rc admin heal start" INFO "$o"; attempt "rc admin heal start" 30; fi
if [ -z "$RECOVERED" ]; then log "DR: restarting all four servers"; K -n $NS rollout restart sts/rustfs >/dev/null 2>&1; sleep 10; attempt "a restart of all four servers" 240; fi
if [ -z "$RECOVERED" ]; then
  # restore the identity files of the two empty drives from the survivors' file: same layout, the empty drive's own id in "this"
  log "DR: restoring the drive identity files of servers 1 and 2"
  if jq -e '.xl.sets[0] | length == 4' "$WORK/format-0.json" >/dev/null 2>&1; then
    for p in 1 2; do
      id=$(jq -r ".xl.sets[0][$p]" "$WORK/format-0.json")
      jq --arg id "$id" '.xl.this = $id' "$WORK/format-0.json" > "$WORK/format-new-$p.json"
      K -n $NS exec -i -c rustfs rustfs-$p -- sh -c 'mkdir -p /data/.rustfs.sys && cat > /data/.rustfs.sys/format.json' < "$WORK/format-new-$p.json" >/dev/null 2>&1 && record DR "step: identity file written on server $p (its own id from the set layout)" INFO "this=${id:0:8}..." || record DR "step: identity file written on server $p" INFO "could not write it"
    done
    K -n $NS delete pod rustfs-1 rustfs-2 --wait=true >/dev/null 2>&1
    attempt "restoring the two drive identity files, then restarting those servers" 300
  else record DR "step: restoring the drive identity files" INFO "format.json has no xl.sets[0] with 4 ids here; layout keys above"; fi
fi
if [ -n "$RECOVERED" ] && [ "$RECOVERED" != nothing ]; then
  # was the data healed too? every object must still read, and the empty servers hold their share again
  sleep 60
  record DR "after the recovery: metadata files on servers 0..3" INFO "$(shards 0) $(shards 1) $(shards 2) $(shards 3) (server 0 had $sh_before)"
  for k in dr/base dr/o1 dr/o6; do as reader s3api get-object --bucket pam-recordings --key $k /tmp/rd >/dev/null; [ $RC = 0 ] && record DR "after the recovery: $k reads" PASS ok || record DR "after the recovery: $k reads" FAIL "$OUT"; done
else
  record DR "volumes of 2 servers lost: no tried step brought the set back; the remaining way is a restore from another copy (backup, replication)" INFO "tried: waiting, rc admin heal start, restart of all four, restore of the drive identity files"
fi
