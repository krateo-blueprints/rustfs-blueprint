# ROLL: a rolling restart of all four servers, one after the other, under continuous writes (4 writers, 64 KB, 0.1 s pause) and reads.
# Run twice: client retries off (AWS_MAX_ATTEMPTS=1) and the client's defaults (5). Reports failed requests and the longest gap between two
# successful writes. Controls: all four pod uids changed, the loop made enough requests, every acknowledged PUT is in the bucket.
sec "ROLL: rolling restart under continuous writes"
GRP=ROLL
. "$here/hack/e2e/lib-dr.sh"
# The chart holds each step of a restart for minReadySeconds (45 s). "Settled": all four servers have been Ready for that long.
settled() { local i; for i in $(seq 1 60); do [ "$(K -n $NS get sts rustfs -o jsonpath='{.status.availableReplicas}/{.status.updatedReplicas}' 2>/dev/null)" = 4/4 ] && return 0; sleep 3; done; return 1; }
lowest_ready() { grep -v UNREADABLE "$1" | awk '{n=gsub("/ready","/ready"); if(m==""||n<m)m=n} END{print m+0}'; }
for mode in "1 raw (client retries off)" "5 default (client default retries)"; do
  settled && record ROLL "control, retries=${mode%% *}: all four servers are settled before the restart" PASS "Ready for at least 45 s" || fatal ROLL "settled" "$(K -n $NS get sts rustfs -o jsonpath='{.status}' 2>/dev/null | cut -c1-300)"
  att=${mode%% *}; tag=roll$att
  log "ROLL: rolling restart under load, AWS_MAX_ATTEMPTS=$att"
  U0=$(uids); [ "$(echo "$U0" | wc -l | tr -d ' ')" = 4 ] || fatal ROLL "servers" "expected 4 before the restart: $U0"
  start_loop $att $tag; sleep 15
  # Once a second: which servers are Ready. A read that fails is written down as such, never as "none".
  : > "$WORK/tl-$tag.txt"
  ( while [ ! -f "$WORK/tl-stop" ]; do o=$(K -n $NS get pods -l app.kubernetes.io/name=rustfs -o json 2>/dev/null | jq -r '[.items|sort_by(.metadata.name)[]|"\(.metadata.name)/\(.metadata.uid[0:4])/\(if .metadata.deletionTimestamp then "ending" elif any(.status.conditions[]?; .type=="Ready" and .status=="True") then "ready" else "starting" end)"]|join(" ")'); echo "$(date +%s) ${o:-UNREADABLE}"; sleep 1; done ) >> "$WORK/tl-$tag.txt" &
  tlpid=$!
  T0=$(date +%s)
  K -n $NS rollout restart sts/rustfs >/dev/null 2>&1
  rs=timeout; for i in $(seq 1 300); do U1=$(uids); [ "$(echo "$U1" | grep -c =)" = 4 ] || { sleep 3; continue; }; same=$(comm -12 <(echo "$U0") <(echo "$U1") | wc -l | tr -d ' '); [ "$same" = 0 ] && [ "$(K -n $NS get sts rustfs -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 4 ] && { rs=ok; break; }; sleep 3; done
  RESTART_SECS=$(( $(date +%s) - T0 ))
  touch "$WORK/tl-stop"; wait $tlpid 2>/dev/null; rm -f "$WORK/tl-stop"
  minready=$(lowest_ready "$WORK/tl-$tag.txt")
  [ "$(grep -vc UNREADABLE "$WORK/tl-$tag.txt")" -ge 5 ] || record ROLL "control, retries=$att: the state of the servers was recorded" INSTR "too few readings"
  [ "$minready" -ge 3 ] && record ROLL "rolling restart, $mode: never fewer than 3 of 4 servers Ready" PASS "read once a second for ${RESTART_SECS}s" || record ROLL "rolling restart, $mode: never fewer than 3 of 4 servers Ready" FAIL "lowest: $minready Ready"
  log "ROLL: servers during the restart (changes only)"; awk '{t=$1; $1=""; if($0!=p){print t $0} p=$0}' "$WORK/tl-$tag.txt" | head -60 | while read -r l; do log "  $l"; done
  sleep 20; stop_loop $tag; ended=$?
  loop_stats $tag
  [ "$rs" = ok ] && [ "$ended" = 0 ] && [ "$LP" -gt 100 ] && record ROLL "control, retries=$att: all four servers were replaced one after the other in ${RESTART_SECS}s with the 4 writers running ($LP successful PUTs)" PASS "$(grep -h '^END' "$WORK/loop-$tag.txt" | tr '\n' ' ')" || record ROLL "control, retries=$att: the load ran through the rolling restart" INSTR "rollout=$rs writers-ended=$ended puts=$LP"
  record ROLL "rolling restart of 4 servers under load, AWS_MAX_ATTEMPTS=$att ($mode)" INFO "restart took ${RESTART_SECS}s; PUT ok=$LP failed=$LB, GET failed=$LG; longest gap between two successful PUTs: ${LGAP}s; first failures: $(grep -E 'FAIL' "$WORK/loop-$tag.txt" | head -3 | cut -c1-150 | tr '\n' '|')"
  [ "$LB" = 0 ] && [ "$LG" = 0 ] && record ROLL "rolling restart, $mode: no request failed" PASS "$LP PUTs, longest gap ${LGAP}s" || record ROLL "rolling restart, $mode: requests failed" INFO "$LB PUT and $LG GET failures"
  n=$(rc_root ls "s/pam-recordings/dr/$tag/" --recursive --json 2>/dev/null | jq -r '.items | length' 2>/dev/null)
  [ -n "$n" ] && [ "$n" -ge "$LP" ] && record ROLL "rolling restart, $mode: every acknowledged PUT is in the bucket ($n objects listed, $LP acknowledged)" PASS ok || record ROLL "rolling restart, $mode: every acknowledged PUT is in the bucket" FAIL "listed=$n acknowledged=$LP"
  K -n $NS_A exec c-recorder -- rm -f /tmp/stop
  wait_ready 300s >/dev/null 2>&1; sleep 20
done

# The servers' logins to the key service end one by one or together, depending on when they started: logins made since the last rolling restart began.
. "$here/hack/e2e/lib-login.sh"
consumer_tokens "$T0" > "$WORK/roll-logins.txt"
record ROLL "logins of the servers after a rolling restart" INFO "$(login_spread "$WORK/roll-logins.txt")"

# A second restart while the servers are Ready but not settled yet, as with two changes shortly after each other.
settled || fatal ROLL "settled" "not settled before the early restart"
K -n $NS delete pod rustfs-0 rustfs-1 rustfs-2 rustfs-3 --wait=true >/dev/null 2>&1; wait_ready 5s; for i in $(seq 1 120); do [ "$(K -n $NS get sts rustfs -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 4 ] && break; sleep 1; done
av=$(K -n $NS get sts rustfs -o jsonpath='{.status.availableReplicas}' 2>/dev/null); : > "$WORK/tl-early.txt"
K -n $NS rollout restart sts/rustfs >/dev/null 2>&1
for i in $(seq 1 40); do o=$(K -n $NS get pods -l app.kubernetes.io/name=rustfs -o json 2>/dev/null | jq -r '[.items|sort_by(.metadata.name)[]|"\(.metadata.name)/\(.metadata.uid[0:4])/\(if .metadata.deletionTimestamp then "ending" elif any(.status.conditions[]?; .type=="Ready" and .status=="True") then "ready" else "starting" end)"]|join(" ")'); echo "$(date +%s) ${o:-UNREADABLE}" >> "$WORK/tl-early.txt"; sleep 1; done
record ROLL "a restart while the servers aren't settled (available before: ${av:-0} of 4): lowest number of Ready servers" INFO "$(lowest_ready "$WORK/tl-early.txt") of 4 (fewer than 3 means writes stop; seen over 40 s)"
awk '{t=$1; $1=""; if($0!=p){print t $0} p=$0}' "$WORK/tl-early.txt" | head -30 | while read -r l; do log "  $l"; done
settled || record ROLL "after the early restart all four servers are settled again" FAIL "$(K -n $NS get pods | tail -5)"
