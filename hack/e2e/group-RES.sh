# RES: resources per pod and the exported metrics. Sourced by hack/e2e.sh when E2E_ONLY=RES with E2E_OTEL=1 (own cluster and install).
#   1 memory and CPU of each of the four servers (the container's cgroup counters, read inside the pod) at rest, during writes and
#     during a heal after one server lost its data
#   2 the metrics the store pushes to a small OpenTelemetry Collector: the capacity metric after writes, and what shows that writes are
#     lost with two of four servers gone. Reads still work then (2+2: reads need 2 drives, writes 3), so by upstream's design /health/ready
#     and rustfs_runtime_readiness_ready stay good; /minio/health/cluster and rustfs_cluster_health_ready{probe="write"} are the signal
sec "RES: memory, CPU and metrics"
[ -n "${E2E_OTEL:-}" ] || fatal RES "setup" "E2E_OTEL=1 is required (the collector)"
shards() { K -n $NS exec -c rustfs rustfs-$1 -- sh -c 'find /data/pam-recordings /data/audit-export -name xl.meta 2>/dev/null | wc -l' 2>/dev/null | tr -d ' \r\n'; }
# one reading per pod: "usec bytes peak" from the container's cgroup (v2, else v1)
cg() { K -n $NS exec -c rustfs rustfs-$1 -- sh -c 'if [ -f /sys/fs/cgroup/cpu.stat ]; then u=$(sed -n "s/^usage_usec //p" /sys/fs/cgroup/cpu.stat); m=$(cat /sys/fs/cgroup/memory.current); p=$(cat /sys/fs/cgroup/memory.peak 2>/dev/null || echo 0); else u=$(( $(cat /sys/fs/cgroup/cpuacct/cpuacct.usage) / 1000 )); m=$(cat /sys/fs/cgroup/memory/memory.usage_in_bytes); p=$(cat /sys/fs/cgroup/memory/memory.max_usage_in_bytes 2>/dev/null || echo 0); fi; echo $u $m $p' 2>/dev/null | tr -d '\r'; }
# sample SECONDS LABEL: CPU in millicores over the window and memory at the end, per pod, as INFO; sets MAXCPU and MAXMEM (MiB)
sample() {
  local w=$1 label=$2 p a b i line; MAXCPU=0; MAXMEM=0; SUMCPU=0; SUMMEM=0; line=""
  for p in 0 1 2 3; do eval "A$p=\$(cg $p)"; done; sleep "$w"
  for p in 0 1 2 3; do
    eval "a=\$A$p"; b=$(cg $p)
    [ -n "$a" ] && [ -n "$b" ] || { line="$line rustfs-$p=unreadable"; continue; }
    set -- $a; au=$1; set -- $b; bu=$1; bm=$2; bp=$3
    mc=$(awk -v a="$au" -v b="$bu" -v w="$w" 'BEGIN{printf "%d", (b-a)/(w*1000)}'); mm=$(awk -v m="$bm" 'BEGIN{printf "%d", m/1048576}'); pk=$(awk -v m="$bp" 'BEGIN{printf "%d", m/1048576}')
    line="$line rustfs-$p=${mc}m/${mm}MiB(peak ${pk})"
    SUMCPU=$((SUMCPU + mc)); SUMMEM=$((SUMMEM + mm)); [ "$mc" -gt "$MAXCPU" ] && MAXCPU=$mc; [ "$mm" -gt "$MAXMEM" ] && MAXMEM=$mm
  done
  record RES "per pod, $label (${w}s window): CPU millicores / memory (container cgroup)" INFO "$line | sum of the 4 servers: ${SUMCPU}m / ${SUMMEM}MiB"
}
scrape() { K -n otel exec scrape -- wget -qO- -T 10 http://otel-collector.otel.svc:8889/metrics 2>/dev/null; }
metric() { scrape | grep -E "^$1(\{| )" | sed 's/^\(.\{0,170\}\).*/\1/'; }
# HTTP status of a path on server N, asked on its loopback address without a login
code() { K -n $NS exec -c rustfs rustfs-$1 -- bash -c 'exec 3<>/dev/tcp/127.0.0.1/9000 && printf "GET %s HTTP/1.0\r\nHost: localhost\r\n\r\n" "$1" >&3 && head -1 <&3' _ "$2" 2>/dev/null | awk '{print $2}' | tr -d '\r'; }
# last value of METRIC that server N itself pushed (series of removed pods stay in the collector for a while); $3: a label to match
of() { local ip; ip=$(K -n $NS get pod rustfs-$1 -o jsonpath='{.status.podIP}'); scrape | grep -E "^$2\{" | grep -F "instance=\"$ip\"" | grep -F "${3:-}" | awk '{print $NF}' | head -1; }
stat() { scrape | grep -E "^$1(\{| )" | awk '{print $NF}' | sort -n | tr '\n' ' '; }

# ---- the metrics exist
n=0; for i in $(seq 1 40); do n=$(scrape | grep -c '^rustfs_'); [ "$n" -gt 0 ] && break; sleep 5; done
[ "$n" -gt 0 ] && record RES "control: the collector exposes rustfs_* series pushed by the store" PASS "$n series lines after $((i*5)) s" || record RES "control: the collector exposes rustfs_* series pushed by the store" INSTR "no rustfs_ series within 200 s (endpoint, network policy or export settings?)"
if [ "$n" = 0 ]; then
  record RES "diagnostics: collector log" INFO "$(K -n otel logs deploy/otel-collector --tail=15 2>&1 | tr '\n' '|' | cut -c1-900)"
  record RES "diagnostics: store pod env" INFO "$(K -n $NS exec -c rustfs rustfs-0 -- env 2>/dev/null | grep -E '^RUSTFS_OBS' | tr '\n' ' ')"
  record RES "diagnostics: store pod to collector port 4318" INFO "$(K -n $NS exec -c rustfs rustfs-0 -- bash -c 'exec 3<>/dev/tcp/otel-collector.otel.svc/4318 && echo open' 2>&1 | tail -1 | cut -c1-200)"
  record RES "diagnostics: scrape pod to collector 8889" INFO "$(K -n otel exec scrape -- wget -qO- -T 5 http://otel-collector.otel.svc:8889/metrics 2>&1 | head -3 | tr '\n' '|' | cut -c1-300)"
fi
record RES "metric names the store exported" INFO "$(scrape | grep -E '^rustfs_' | sed 's/[{ ].*//' | sort -u | head -60 | tr '\n' ' ')"
record RES "readiness metric, all servers up" INFO "$(stat rustfs_runtime_readiness_ready)"
record RES "capacity metric, before writes" INFO "$(stat rustfs_capacity_current_bytes)"

# ---- 1 at rest, then during writes
K -n $NS_A exec c-recorder -- sh -c 'head -c 4194304 /dev/urandom > /tmp/blob' >/dev/null 2>&1
log "RES: preload"
K -n $NS_A exec c-recorder -- sh -c 'i=0; while [ $i -lt 60 ]; do aws s3api put-object --bucket pam-recordings --key res/pre/$i --body /tmp/blob >/dev/null 2>&1 || echo FAIL $i; i=$((i+1)); done' | head -3
sleep 45
sample 60 "at rest, 4 servers, 60 objects of 4 MiB stored"
rest_cpu=$MAXCPU; rest_mem=$MAXMEM; rest_sumcpu=$SUMCPU; rest_summem=$SUMMEM
CAP0=$(stat rustfs_capacity_current_bytes)
K -n $NS_A exec c-recorder -- sh -c 'rm -f /tmp/stop /tmp/w.out.*; head -c 65536 /dev/urandom > /tmp/blob64; for w in 1 2 3 4; do cat > /tmp/w.$w.sh <<"L"
i=0; bad=0
while [ ! -f /tmp/stop ]; do i=$((i+1)); aws s3api put-object --bucket pam-recordings --key res/w/W-$i --body /tmp/blob64 >/dev/null 2>&1 || bad=$((bad+1)); sleep 0.1; done
echo "puts=$i failed=$bad" > /tmp/w.out.W
L
sed -i "s/W-/w$w-/; s/w.out.W/w.out.$w/" /tmp/w.$w.sh; nohup sh /tmp/w.$w.sh >/dev/null 2>&1 & done' >/dev/null 2>&1
sleep 5; sample 60 "during continuous writes (4 writers, 64 KB objects, 0.1 s pause)"
wr_cpu=$MAXCPU; wr_mem=$MAXMEM; wr_sumcpu=$SUMCPU; wr_summem=$SUMMEM
K -n $NS_A exec c-recorder -- sh -c 'touch /tmp/stop'; sleep 12
record RES "writes in that window, per writer" INFO "$(K -n $NS_A exec c-recorder -- sh -c "cat /tmp/w.out.[1-4]" 2>&1 | tr '\n' '|')"
sleep 75  # one measurement and one export
CAP1=$(stat rustfs_capacity_current_bytes)
record RES "capacity metric after the writes" INFO "before: $CAP0 after: $CAP1"
[ -n "$CAP0" ] && [ -n "$CAP1" ] && [ "$CAP0" != "$CAP1" ] && record RES "the capacity metric changes when data is written" PASS "before $CAP0 -> after $CAP1" || record RES "the capacity metric changes when data is written" FAIL "before '$CAP0' after '$CAP1' (measured every 30 s here, exported every 30 s)"

# ---- heal: one server loses its data
log "RES: server 2 loses its data"
K -n $NS exec -c rustfs rustfs-2 -- sh -c 'find /data -mindepth 1 -maxdepth 1 -exec rm -rf {} +' >/dev/null 2>&1
w2=$(shards 2); [ "$w2" = 0 ] && record RES "control: the data of server 2 is gone" PASS "0 object files" || record RES "control: the data of server 2 is gone" INSTR "$w2 object files left"
T0=$SECONDS; K -n $NS delete pod rustfs-2 --wait=false >/dev/null 2>&1
hp=0; hm=0; healed=-1; peakcpu=0
while [ $((SECONDS - T0)) -lt 420 ]; do
  sample 10 "during the heal, t=$((SECONDS - T0)) s"; [ "$MAXCPU" -gt "$peakcpu" ] && peakcpu=$MAXCPU; [ "$MAXMEM" -gt "$hm" ] && hm=$MAXMEM
  ref=$(shards 0); n2=$(shards 2)
  if [ -n "$ref" ] && [ "$ref" -gt 0 ] && [ "$n2" = "$ref" ]; then healed=$((SECONDS - T0)); break; fi
done
record RES "heal of server 2: seconds until it holds every object file again (-1 = not within 420 s)" INFO "$healed"
record RES "sum for the whole installation: at rest ${rest_sumcpu}m / ${rest_summem}MiB; writing ${wr_sumcpu}m / ${wr_summem}MiB" INFO "sum of the 4 servers, from the windows above"
record RES "heal: highest CPU of any server (millicores) and highest memory (MiB) over the windows" INFO "cpu ${peakcpu}m mem ${hm}MiB (at rest: cpu ${rest_cpu}m mem ${rest_mem}MiB; writing: cpu ${wr_cpu}m mem ${wr_mem}MiB)"
[ "$healed" -ge 0 ] && record RES "the set healed server 2 by itself while measured" PASS "${healed}s" || record RES "the set healed server 2 by itself while measured" FAIL "not within 420 s"
sleep 40

# ---- write quorum lost: servers 2 and 3 stay away until the check is done
W='probe="write"'
log "RES: scaled to two of four servers"
b0=$(code 0 /minio/health/cluster); b1=$(code 1 /minio/health/cluster); sleep 35
g0=$(of 0 rustfs_cluster_health_ready "$W"); g1=$(of 1 rustfs_cluster_health_ready "$W")
[ "$b0 $b1 $g0 $g1" = "200 200 1 1" ] && record RES "control: with four servers the write check is good" PASS "HTTP $b0 $b1, metric $g0 $g1" || record RES "control: with four servers the write check is good" FAIL "HTTP '$b0' '$b1', metric '$g0' '$g1'"
K -n $NS scale sts rustfs --replicas=2 >/dev/null 2>&1
for i in $(seq 1 36); do [ -z "$(K -n $NS get pod rustfs-2 rustfs-3 --ignore-not-found -o name 2>/dev/null)" ] && break; sleep 5; done
gone=$(K -n $NS get pod rustfs-2 rustfs-3 --ignore-not-found -o name 2>/dev/null)
[ -z "$gone" ] && record RES "control: two servers are gone" PASS "after $((i*5)) s" || record RES "control: two servers are gone" INSTR "$gone"
T1=$SECONDS; c0=""; c1=""; m0=""; m1=""
while [ $((SECONDS - T1)) -lt 180 ]; do
  c0=$(code 0 /minio/health/cluster); c1=$(code 1 /minio/health/cluster)
  m0=$(of 0 rustfs_cluster_health_ready "$W"); m1=$(of 1 rustfs_cluster_health_ready "$W")
  [ "$c0 $c1 $m0 $m1" = "503 503 0 0" ] && break; sleep 10
done
[ "$c0 $c1" = "503 503" ] && record RES "/minio/health/cluster answers 503 when writes are lost" PASS "both survivors" || record RES "/minio/health/cluster answers 503 when writes are lost" FAIL "'$c0' '$c1' after $((SECONDS - T1)) s"
[ "$m0 $m1" = "0 0" ] && record RES "the write metric falls to 0 when writes are lost" PASS "after $((SECONDS - T1)) s" || record RES "the write metric falls to 0 when writes are lost" FAIL "'$m0' '$m1' after $((SECONDS - T1)) s"
record RES "two of four servers: node readiness, which follows reads" INFO "/health/ready: $(code 0 /health/ready) $(code 1 /health/ready); rustfs_runtime_readiness_ready: $(of 0 rustfs_runtime_readiness_ready) $(of 1 rustfs_runtime_readiness_ready)"
K -n $NS_A exec c-recorder -- aws s3api put-object --bucket pam-recordings --key res/lost/1 --body /tmp/blob64 >/dev/null 2>&1 && record RES "control: a write is refused with two servers" FAIL "it was accepted" || record RES "control: a write is refused with two servers" PASS "refused"
K -n $NS scale sts rustfs --replicas=4 >/dev/null 2>&1
for i in $(seq 1 60); do [ "$(K -n $NS get sts rustfs -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 4 ] && break; sleep 5; done
T2=$SECONDS
while [ $((SECONDS - T2)) -lt 180 ]; do
  c0=$(code 0 /minio/health/cluster); c1=$(code 1 /minio/health/cluster)
  m0=$(of 0 rustfs_cluster_health_ready "$W"); m1=$(of 1 rustfs_cluster_health_ready "$W")
  [ "$c0 $c1 $m0 $m1" = "200 200 1 1" ] && break; sleep 10
done
[ "$c0 $c1 $m0 $m1" = "200 200 1 1" ] && record RES "the write check and its metric are good again with four servers" PASS "after $((SECONDS - T2)) s" || record RES "the write check and its metric are good again with four servers" FAIL "HTTP '$c0' '$c1', metric '$m0' '$m1'"
