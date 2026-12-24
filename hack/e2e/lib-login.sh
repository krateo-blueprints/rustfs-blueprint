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
