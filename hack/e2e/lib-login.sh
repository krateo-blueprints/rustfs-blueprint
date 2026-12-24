# Shared by the groups TTL and HOUR: the store's logins to the key service and a loop of encrypted writes.
store_state() { K -n $NS get pods -l app.kubernetes.io/name=rustfs -o jsonpath='{range .items[*]}{.metadata.name}={.metadata.uid}/{.status.containerStatuses[0].restartCount} {end}'; }
consumer_tokens() { # "accessor creation_epoch ttl" per line: tokens with the consumer policy created at or after epoch $1 (older, long-lived tokens are not counted)
  local acc
  for acc in $(bao_a list -format=json auth/token/accessors 2>/dev/null | jq -r '.[]' 2>/dev/null); do
    bao_a token lookup -accessor -format=json "$acc" 2>/dev/null | jq -r --arg a "$acc" --argjson since "$1" 'select((.data.policies|index("consumer-rustfs")) != null and .data.creation_time >= $since) | "\($a) \(.data.creation_time) \(.data.ttl)"' 2>/dev/null
  done
}
count_alive() { # file from consumer_tokens; sets alive and checked. </dev/null: kubectl exec -i would read the rest of the list
  local acc rest; alive=0; checked=0
  while read -r acc rest; do checked=$((checked+1)); bao_a token lookup -accessor -format=json "$acc" </dev/null >/dev/null 2>&1 && alive=$((alive+1)); done < "$1"; }
count() { awk -v r="$1" '$2==r{n++} END{print n+0}' "$2"; }
longest_bad() { awk '$2=="bad"{if(!b)b=$1; d=$1-b; if(d>m)m=d} $2=="ok"{b=0} END{print m+0}' "$1"; } # seconds from the first to the last refused write in a row
# Encrypted writes, one after the other with client retries off, to every server directly and at the same time, until epoch $2. Per line: epoch, ok or bad. Results in $WORK/s0.txt to s3.txt.
server_loops() { # key prefix, end epoch
  local i ip pids=()
  for i in 0 1 2 3; do
    ip=$(K -n $NS get pod rustfs-$i -o jsonpath='{.status.podIP}')
    K -n "$(ns_of recorder)" exec c-recorder -- env AWS_MAX_ATTEMPTS=1 "AWS_ENDPOINT_URL_S3=http://$ip:9000" sh -c 'n=0; while [ $(date +%s) -lt "$1" ]; do n=$((n+1)); if aws s3api put-object --bucket pam-recordings --key "$2/$n" --body /etc/hostname --server-side-encryption aws:kms --ssekms-key-id store-key >/dev/null 2>&1; then r=ok; else r=bad; fi; echo "$(date +%s) $r"; done' sh "$2" "$(echo "$1" | tr ' ' '-')/$i" > "$WORK/s$i.txt" 2>/dev/null & pids+=($!)
  done
  wait "${pids[@]}"
}
pauses() { awk '$2=="bad"{if(!l || $1-l>40)n++; l=$1} END{print n+0}' "$1"; } # refusals more than 40 s apart are different pauses
# Do the pauses of the servers fall together? Seconds in which 1, 2, 3 or all 4 servers refused, from the first refusal to the last of each server's pause.
overlap() { python3 - "$WORK" <<'PY'
import sys
iv=[]
for i in range(4):
    g=[]
    for l in open(f"{sys.argv[1]}/s{i}.txt"):
        t,r=l.split()
        if r=="bad":
            if not g or int(t)-g[-1][1]>40: g.append([int(t),int(t)])
            g[-1][1]=int(t)
    iv.append(g)
n={}
for g in iv:
    for a,b in g:
        for s in range(a,b+1): n[s]=n.get(s,0)+1
print("seconds with 1, 2, 3, all 4 servers refusing at the same time: "+", ".join(str(sum(v==k for v in n.values())) for k in (1,2,3,4)))
PY
}
login_spread() { awk '{print $2}' "$1" | sort -n | awk 'NR==1{a=$1} {b=$1; s=s" "($1-a)} END{print NR" logins, seconds after the first:"s}'; } # file from consumer_tokens
# What a client gets for each operation during a pause: HTTP status and S3 error code, from server 0, until epoch $1. Per line: epoch, operation, HTTP status, code or ok.
# The status is read from the client's own debug output, of which nothing else is kept (it contains signatures).
op_codes() {
  local ip end=$1 pids=(); ip=$(K -n $NS get pod rustfs-0 -o jsonpath='{.status.podIP}')
  cat > "$WORK/ops.sh" <<'SH'
run() { # name, aws arguments
  n=$1; shift; o=$(aws --debug "$@" 2>&1); rc=$?
  h=$(printf '%s' "$o" | grep -oE 'HTTP/1.1" [0-9]{3}' | tail -1 | cut -d' ' -f2); c=$(printf '%s' "$o" | grep -oE 'An error occurred \([A-Za-z0-9]+\)' | tail -1 | sed 's/.*(\(.*\))/\1/')
  [ $rc = 0 ] && c=ok; echo "$(date +%s) $n ${h:-none} ${c:-unknown}"; }
end=$1; kind=$2
if [ "$kind" = list ]; then while [ $(date +%s) -lt $end ]; do run ListObjectsV2 s3api list-objects-v2 --bucket erasure-ledger --max-items 1; done; exit; fi
B="--bucket pam-recordings"; E="--server-side-encryption aws:kms --ssekms-key-id store-key"
for i in $(seq 1 60); do aws s3api put-object $B --key ops/r --body /etc/hostname $E >/dev/null 2>&1 && break; sleep 1; done
for i in $(seq 1 60); do U=$(aws s3api create-multipart-upload $B --key ops/m $E --query UploadId --output text 2>/dev/null) && break; sleep 1; done
while [ $(date +%s) -lt $end ]; do
  run PutObject s3api put-object $B --key ops/w --body /etc/hostname $E
  run GetObject s3api get-object $B --key ops/r /tmp/ops.out
  run UploadPart s3api upload-part $B --key ops/m --part-number 1 --upload-id "$U" --body /etc/hostname
  run CreateMultipartUpload s3api create-multipart-upload $B --key ops/n $E
done
SH
  for c in recorder:data ledger-reader:list; do
    K -n "$(ns_of ${c%%:*})" exec -i "c-${c%%:*}" -- env AWS_MAX_ATTEMPTS=1 "AWS_ENDPOINT_URL_S3=http://$ip:9000" sh -s "$end" "${c##*:}" < "$WORK/ops.sh" > "$WORK/ops-${c##*:}.txt" 2>/dev/null & pids+=($!)
  done
  wait "${pids[@]}"
}
