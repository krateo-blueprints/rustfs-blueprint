# Shared by the ROLL and LOST groups (sourced by them): helpers, a continuous-write load of 4 writers (64 KB objects, 0.1 s pause), baseline objects.
shards() { K -n $NS exec -c rustfs rustfs-$1 -- sh -c 'find /data/pam-recordings /data/audit-export -name xl.meta 2>/dev/null | wc -l' 2>/dev/null | tr -d ' \r\n'; }
READ_OK() { K -n $NS_A exec c-reader -- sh -c "AWS_MAX_ATTEMPTS=1 aws s3api get-object --bucket pam-recordings --key dr/base /tmp/rd >/dev/null 2>&1" >/dev/null 2>&1; }
WRITE_OK() { K -n $NS_A exec c-recorder -- sh -c "AWS_MAX_ATTEMPTS=1 aws s3api put-object --bucket pam-recordings --key dr/probe-$RANDOM --body /etc/hostname >/dev/null 2>&1" >/dev/null 2>&1; }
uids() { K -n $NS get pods -l app.kubernetes.io/name=rustfs -o jsonpath='{range .items[*]}{.metadata.name}={.metadata.uid}{"\n"}{end}' 2>/dev/null | sort; }
# start_loop ATTEMPTS TAG: 4 writers in the recorder pod; each repeats PUT of a 64 KB object, GET of a fixed key, sleep 0.1 s.
# One line per request: epoch-second, kind, number, ok or FAIL plus the first 110 characters of the client's error.
start_loop() {
  local w
  K -n $NS_A exec c-recorder -- sh -c "rm -f /tmp/stop /tmp/loop.$2.*; head -c 65536 /dev/urandom > /tmp/blob64" >/dev/null 2>&1
  for w in 1 2 3 4; do
    K -n $NS_A exec c-recorder -- sh -c "cat > /tmp/loop.$2.$w.sh <<'L'
i=0; ok=0; bad=0; gbad=0
while [ ! -f /tmp/stop ]; do
  i=\$((i+1)); t=\$(date +%s)
  if AWS_MAX_ATTEMPTS=$1 aws s3api put-object --bucket pam-recordings --key dr/$2/w$w-\$i --body /tmp/blob64 >/tmp/lerr.$w 2>&1; then ok=\$((ok+1)); echo \"\$t PUT \$i ok\" >> /tmp/loop.$2.$w; else bad=\$((bad+1)); echo \"\$t PUT \$i FAIL \$(tr -d '\\n' </tmp/lerr.$w | cut -c1-110)\" >> /tmp/loop.$2.$w; fi
  if ! AWS_MAX_ATTEMPTS=$1 aws s3api get-object --bucket pam-recordings --key dr/base /tmp/lg.$w >/tmp/lerr.$w 2>&1; then gbad=\$((gbad+1)); echo \"\$t GET FAIL \$(tr -d '\\n' </tmp/lerr.$w | cut -c1-110)\" >> /tmp/loop.$2.$w; fi
  sleep 0.1
done
echo \"END puts=\$i ok=\$ok bad=\$bad getbad=\$gbad\" >> /tmp/loop.$2.$w
L
nohup sh /tmp/loop.$2.$w.sh >/dev/null 2>&1 &" >/dev/null 2>&1
  done
}
stop_loop() { # tag: stops all writers and waits for their END lines (up to 120 s)
  K -n $NS_A exec c-recorder -- sh -c "touch /tmp/stop" >/dev/null 2>&1
  local i; for i in $(seq 1 60); do [ "$(K -n $NS_A exec c-recorder -- sh -c "cat /tmp/loop.$1.[1-4] 2>/dev/null | grep -c '^END'" 2>/dev/null | tr -d ' \r')" = 4 ] && return 0; sleep 2; done; return 1
}
# loop_stats TAG: reads the four logs into $WORK/loop-TAG.txt; sets LP (ok PUTs), LB (failed PUTs), LG (failed GETs), LGAP (longest gap in seconds
# between two consecutive successful PUTs, all writers merged; seconds resolution), LWAIT (longest single failed-then-ok stretch of one writer)
loop_stats() {
  K -n $NS_A exec c-recorder -- sh -c "cat /tmp/loop.$1.[1-4]" > "$WORK/loop-$1.txt" 2>&1
  LP=$(grep -c ' PUT .* ok$' "$WORK/loop-$1.txt"); LB=$(grep -c ' PUT .* FAIL' "$WORK/loop-$1.txt"); LG=$(grep -c ' GET FAIL' "$WORK/loop-$1.txt")
  LGAP=$(grep ' PUT .* ok$' "$WORK/loop-$1.txt" | awk '{print $1}' | sort -n | awk 'NR>1{d=$1-p; if(d>m)m=d} {p=$1} END{print m+0}')
}
as recorder s3api put-object --bucket pam-recordings --key dr/base --body /etc/hostname
[ $RC = 0 ] && record $GRP "baseline object written" PASS ok || fatal $GRP "baseline" "$OUT"
for i in 1 2 3 4 5 6; do as recorder s3api put-object --bucket pam-recordings --key dr/o$i --body /etc/hostname >/dev/null; done
BASE_SHARDS=$(shards 0)
[ "${BASE_SHARDS:-0}" -ge 7 ] 2>/dev/null && record $GRP "control: metadata files on server 0" PASS "$BASE_SHARDS" || fatal $GRP "layout" "server 0 has '$BASE_SHARDS' metadata files"
