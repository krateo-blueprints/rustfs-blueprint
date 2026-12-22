# ROLL: a rolling restart of all four servers, one after the other, under continuous writes (4 writers, 64 KB, 0.1 s pause) and reads.
# Run twice: client retries off (AWS_MAX_ATTEMPTS=1) and the client's defaults (5). Reports failed requests and the longest gap between two
# successful writes. Controls: all four pod uids changed, the loop made enough requests, every acknowledged PUT is in the bucket.
sec "ROLL: rolling restart under continuous writes"
GRP=ROLL
. "$here/hack/e2e/lib-dr.sh"
for mode in "1 raw (client retries off)" "5 default (client default retries)"; do
  att=${mode%% *}; tag=roll$att
  log "ROLL: rolling restart under load, AWS_MAX_ATTEMPTS=$att"
  U0=$(uids); start_loop $att $tag; sleep 15
  T0=$(date +%s)
  K -n $NS rollout restart sts/rustfs >/dev/null 2>&1
  rs=timeout; for i in $(seq 1 300); do U1=$(uids); same=$(comm -12 <(echo "$U0") <(echo "$U1") | wc -l | tr -d ' '); [ "$same" = 0 ] && [ "$(K -n $NS get sts rustfs -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 4 ] && { rs=ok; break; }; sleep 3; done
  RESTART_SECS=$(( $(date +%s) - T0 ))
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
