# TTL: the key-service login token is short-lived. Sourced by hack/e2e.sh when E2E_ONLY=TTL (own cluster and install).
# The store logs in to OpenBao with Kubernetes auth. The consumer role is changed to a 60 s token TTL and a 90 s maximum TTL (so
# a renewal alone cannot keep a token alive past 90 s), the store pods are restarted once to take fresh short-lived tokens, and
# then, WITHOUT another restart, an encrypted object is written well after the first tokens have expired: the store has to log
# in again by itself. Controls: OpenBao shows the first tokens as expired, and a new token exists afterwards.
sec "TTL: a store whose key-service token has expired logs in again"
. "$here/hack/e2e/lib-login.sh"
ROLE=auth/kubernetes/role/consumer-rustfs
r=$(bao_a read -format=json $ROLE 2>/dev/null) || fatal TTL "role" "cannot read $ROLE"
record TTL "the consumer role before the change" INFO "ttl=$(echo "$r" | jq -r '.data.token_ttl') max_ttl=$(echo "$r" | jq -r '.data.token_max_ttl') period=$(echo "$r" | jq -r '.data.token_period // 0') policies=$(echo "$r" | jq -r '(.data.token_policies // .data.policies) | join(",")')"
args=("bound_service_account_names=$(echo "$r" | jq -r '.data.bound_service_account_names | join(",")')"
      "bound_service_account_namespaces=$(echo "$r" | jq -r '.data.bound_service_account_namespaces | join(",")')"
      "token_policies=$(echo "$r" | jq -r '(.data.token_policies // .data.policies) | join(",")')"
      token_ttl=60s token_max_ttl=90s)
[ "$(echo "$r" | jq -r '.data.token_period // 0')" != 0 ] && args+=(token_period=0)
aud=$(echo "$r" | jq -r '.data.audience // empty'); [ -n "$aud" ] && args+=("audience=$aud")
bao_a write $ROLE "${args[@]}" >/dev/null 2>&1 || fatal TTL "role write" "cannot update the role"
r2=$(bao_a read -format=json $ROLE)
{ [ "$(echo "$r2" | jq -r '.data.token_ttl')" = 60 ] && [ "$(echo "$r2" | jq -r '.data.token_max_ttl')" = 90 ] && [ "$(echo "$r2" | jq -r '.data.token_period // 0')" = 0 ]; } && record TTL "control: the role now has a 60 s TTL and a 90 s max TTL (no period)" PASS "bound names/namespaces/policies kept: $(echo "$r2" | jq -r '[.data.bound_service_account_names[], .data.bound_service_account_namespaces[]] | join(",")')" || fatal TTL "role" "the role does not carry the short TTL: $(echo "$r2" | jq -c '.data | {token_ttl, token_max_ttl, token_period}')"

# OpenBao's own reconcile job writes the role back every 10 minutes. Without this pause the short lifetimes disappear in the middle of the
# test, no login expires any more and "nothing was refused" means nothing (it happened on 24 December).
K -n $NS_BAO patch cronjob openbao-reconcile -p '{"spec":{"suspend":true}}' >/dev/null 2>&1; for _ in $(seq 1 24); do [ -z "$(K -n $NS_BAO get cronjob openbao-reconcile -o jsonpath='{.status.active}')" ] && break; sleep 5; done
[ "$(K -n $NS_BAO get cronjob openbao-reconcile -o jsonpath='{.spec.suspend}')" = true ] || fatal TTL "reconcile" "cannot pause OpenBao's reconcile job"
bao_a write $ROLE "${args[@]}" >/dev/null 2>&1; role_ttl() { bao_a read -format=json $ROLE 2>/dev/null | jq -r '"\(.data.token_ttl) \(.data.token_max_ttl) \(.data.token_period // 0)"'; }
[ "$(role_ttl)" = "60 90 0" ] && record TTL "control: OpenBao's reconcile job is paused and the role keeps the short lifetimes" PASS "60 90 0" || fatal TTL "role" "$(role_ttl)"

# fresh logins with the short TTL: one restart of the set
T_RESTART=$(date +%s)
# The first part measures RustFS with its own default timeout of 30 s; the blueprint installs it with 5 s.
K -n $NS set env sts/rustfs -c rustfs RUSTFS_KMS_TIMEOUT_SECS=30 >/dev/null 2>&1 || fatal TTL "default timeout" "cannot set the variable"
sleep 5; wait_ready 600s && record TTL "the store restarted once and is Ready (fresh short-lived logins)" PASS ok || fatal TTL "restart" "not Ready: $(K -n $NS get pods | tail -5)"
as recorder s3api put-object --bucket pam-recordings --key ttl/first --body /etc/hostname --server-side-encryption aws:kms --ssekms-key-id store-key
[ $RC = 0 ] && record TTL "an encrypted write right after the restart succeeds" PASS ok || fatal TTL "first write" "$OUT"
consumer_tokens "$T_RESTART" > "$WORK/ttl-t1.txt"
n1=$(wc -l < "$WORK/ttl-t1.txt" | tr -d ' ')
[ "$n1" -ge 1 ] && [ "$(awk '$3 > 60' "$WORK/ttl-t1.txt" | wc -l | tr -d ' ')" = 0 ] && record TTL "control: OpenBao holds $n1 consumer token(s) issued since the restart, each with at most 60 s left" PASS "largest remaining TTL: $(awk '{print $3}' "$WORK/ttl-t1.txt" | sort -n | tail -1)s" || fatal TTL "tokens" "no consumer token found in OpenBao"
S0=$(store_state)

# well past the 90 s maximum
log "TTL: sleeping 160 s so that the first tokens are past their maximum TTL"
sleep 160
count_alive "$WORK/ttl-t1.txt"
{ [ $alive = 0 ] && [ $checked = $n1 ]; } && record TTL "control: all $n1 first tokens are expired in OpenBao (lookup by accessor fails)" PASS "after 160 s, max TTL 90 s" || record TTL "control: the first tokens are expired in OpenBao" INSTR "$alive of $checked checked still valid, expected 0 of $n1"


# A login that reaches its maximum lifetime. RustFS renews at half the remaining lifetime and refuses a login with less than its timeout
# left, so before the end of every cycle a server refuses encrypted requests for about that long, then logs in again. Each server is
# measured on its own address: behind the Service a server that never came back would be hidden by the others.
measure() { # label, seconds, longest pause allowed
  local label=$1 secs=$2 max=$3 i ok bad lb exp tail60 end t0
  t0=$(date +%s); end=$((t0 + secs)); server_loops "ttl/$label" "$end"
  for i in 0 1 2 3; do
    ok=$(count ok "$WORK/s$i.txt"); bad=$(count bad "$WORK/s$i.txt"); lb=$(longest_bad "$WORK/s$i.txt"); exp=$(pauses "$WORK/s$i.txt")
    tail60=$(awk -v e="$end" '$1>e-100 && $2=="ok"{n++} END{print n+0}' "$WORK/s$i.txt")
    # 90 s per cycle: at least secs/90 - 1 pauses have to be seen, or the logins did not expire and the numbers mean nothing
    [ "$exp" -ge $((secs / 90 - 1)) ] && record TTL "$label, rustfs-$i, control: the login reached its maximum during the test" PASS "$exp times" || record TTL "$label, rustfs-$i, control: the login reached its maximum during the test" INSTR "$exp pauses seen, at least $((secs / 90 - 1)) expected"
    { [ "$lb" -le "$max" ] && [ "$tail60" -ge 5 ]; } && record TTL "$label, rustfs-$i: every pause ends by itself within $max s" PASS "$bad of $((ok+bad)) writes refused in $secs s, longest pause $lb s" || record TTL "$label, rustfs-$i: every pause ends by itself within $max s" FAIL "$bad of $((ok+bad)) refused, longest $lb s, ok in the last 100 s: $tail60"
  done
  record TTL "$label: do the pauses of the servers fall together" INFO "$(overlap)"
  [ "$(role_ttl)" = "60 90 0" ] && record TTL "$label, control: the role still has the short lifetimes at the end" PASS "60 90 0" || record TTL "$label, control: the role still has the short lifetimes at the end" INSTR "$(role_ttl)"
}
op_codes $(( $(date +%s) + 300 )) & opid=$!
measure "timeout 30 s" 300 40
wait $opid
for op in PutObject GetObject UploadPart CreateMultipartUpload ListObjectsV2; do
  sum=$(cat "$WORK/ops-data.txt" "$WORK/ops-list.txt" | awk -v o=$op '$2==o{n[$3" "$4]++} END{for(k in n) printf "%s x%d, ", k, n[k]}')
  grep -hq " $op 200 ok" "$WORK/ops-data.txt" "$WORK/ops-list.txt" && record TTL "answers to $op (HTTP status, code, how often)" INFO "$sum" || record TTL "control: $op works outside the pause" INSTR "${sum:-no answer recorded}"
  # clients repeat 5xx and give up at 4xx: a pause must never look like a refusal
  [ -z "$(cat "$WORK/ops-data.txt" "$WORK/ops-list.txt" | awk -v o=$op '$2==o && $4!="ok" && $3!="503"')" ] && record TTL "$op: during a pause a client gets 503 and nothing else" PASS "$sum" || record TTL "$op: during a pause a client gets 503 and nothing else" FAIL "$sum"
done
S1=$(store_state); [ "$S0" = "$S1" ] && record TTL "the store pods were not restarted during the test (same uids and restart counts)" PASS "$S1" || record TTL "the store pods were not restarted during the test" FAIL "before: $S0 after: $S1"

# the blueprint's own value
K -n $NS set env sts/rustfs -c rustfs RUSTFS_KMS_TIMEOUT_SECS=5 >/dev/null 2>&1 || fatal TTL "timeout" "cannot set the variable"
sleep 5; wait_ready 600s || fatal TTL "restart" "not Ready with 5 s"
measure "timeout 5 s" 480 10
K -n $NS_BAO patch cronjob openbao-reconcile -p '{"spec":{"suspend":false}}' >/dev/null 2>&1
