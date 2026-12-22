# TTL: the key-service login token is short-lived. Sourced by hack/e2e.sh when E2E_ONLY=TTL (own cluster and install).
# The store logs in to OpenBao with Kubernetes auth. The consumer role is changed to a 60 s token TTL and a 90 s maximum TTL (so
# a renewal alone cannot keep a token alive past 90 s), the store pods are restarted once to take fresh short-lived tokens, and
# then, WITHOUT another restart, an encrypted object is written well after the first tokens have expired: the store has to log
# in again by itself. Controls: OpenBao shows the first tokens as expired, and a new token exists afterwards.
sec "TTL: a store whose key-service token has expired logs in again"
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

# fresh logins with the short TTL: one restart of the set
T_RESTART=$(date +%s)
K -n $NS rollout restart sts/rustfs >/dev/null 2>&1
sleep 5; wait_ready 600s && record TTL "the store restarted once and is Ready (fresh short-lived logins)" PASS ok || fatal TTL "restart" "not Ready: $(K -n $NS get pods | tail -5)"
store_state() { K -n $NS get pods -l app.kubernetes.io/name=rustfs -o jsonpath='{range .items[*]}{.metadata.name}={.metadata.uid}/{.status.containerStatuses[0].restartCount} {end}'; }
consumer_tokens() { # "accessor creation_epoch ttl" per line: tokens with the consumer policy created at or after epoch $1 (older, long-lived tokens are not counted)
  local acc
  for acc in $(bao_a list -format=json auth/token/accessors 2>/dev/null | jq -r '.[]' 2>/dev/null); do
    bao_a token lookup -accessor -format=json "$acc" 2>/dev/null | jq -r --arg a "$acc" --argjson since "$1" 'select((.data.policies|index("consumer-rustfs")) != null and .data.creation_time >= $since) | "\($a) \(.data.creation_time) \(.data.ttl)"' 2>/dev/null
  done
}
as recorder s3api put-object --bucket pam-recordings --key ttl/first --body /etc/hostname --server-side-encryption aws:kms --ssekms-key-id store-key
[ $RC = 0 ] && record TTL "an encrypted write right after the restart succeeds" PASS ok || fatal TTL "first write" "$OUT"
consumer_tokens "$T_RESTART" > "$WORK/ttl-t1.txt"
n1=$(wc -l < "$WORK/ttl-t1.txt" | tr -d ' ')
[ "$n1" -ge 1 ] && [ "$(awk '$3 > 60' "$WORK/ttl-t1.txt" | wc -l | tr -d ' ')" = 0 ] && record TTL "control: OpenBao holds $n1 consumer token(s) issued since the restart, each with at most 60 s left" PASS "largest remaining TTL: $(awk '{print $3}' "$WORK/ttl-t1.txt" | sort -n | tail -1)s" || fatal TTL "tokens" "no consumer token found in OpenBao"
S0=$(store_state)

# well past the 90 s maximum
log "TTL: sleeping 160 s so that the first tokens are past their maximum TTL"
sleep 160
alive=0; while read -r acc rest; do bao_a token lookup -accessor -format=json "$acc" >/dev/null 2>&1 && alive=$((alive+1)); done < "$WORK/ttl-t1.txt"
[ $alive = 0 ] && record TTL "control: all $n1 first tokens are expired in OpenBao (lookup by accessor fails)" PASS "after 160 s, max TTL 90 s" || record TTL "control: the first tokens are expired in OpenBao" INSTR "$alive of $n1 still valid"

as recorder s3api put-object --bucket pam-recordings --key ttl/after-expiry --body /etc/hostname --server-side-encryption aws:kms --ssekms-key-id store-key
[ $RC = 0 ] && record TTL "an encrypted write well after the first tokens expired succeeds, without a restart" PASS ok || record TTL "an encrypted write well after the first tokens expired succeeds" FAIL "$(printf '%s' "$OUT" | tr '\n' ' ' | cut -c1-240)"
consumer_tokens "$((T_RESTART + 91))" > "$WORK/ttl-t2.txt"
new=$(wc -l < "$WORK/ttl-t2.txt" | tr -d ' ')
[ $new -ge 1 ] && record TTL "the store logged in again by itself: $new token(s) in OpenBao issued after the first ones had expired" PASS "no restart" || record TTL "the store logged in again by itself" FAIL "no new consumer token after the write"
as recorder s3api get-object --bucket pam-recordings --key ttl/after-expiry /tmp/ttl-out; [ $RC = 0 ] && record TTL "the object written after the expiry reads back" PASS ok || record TTL "the object written after the expiry reads back" FAIL "$OUT"
log "TTL: sleeping 190 s more (a second expiry)"
sleep 190
as recorder s3api put-object --bucket pam-recordings --key ttl/second --body /etc/hostname --server-side-encryption aws:kms --ssekms-key-id store-key
[ $RC = 0 ] && record TTL "an encrypted write after a second expiry (350 s after the restart) succeeds" PASS ok || record TTL "an encrypted write after a second expiry succeeds" FAIL "$(printf '%s' "$OUT" | tr '\n' ' ' | cut -c1-240)"
S1=$(store_state); [ "$S0" = "$S1" ] && record TTL "the store pods were not restarted during the test (same uids and restart counts)" PASS "$S1" || record TTL "the store pods were not restarted during the test" FAIL "before: $S0 after: $S1"
record TTL "store log lines about the login (last 3, cut)" INFO "$(K -n $NS logs rustfs-0 -c rustfs --tail=500 2>&1 | grep -iE 'login|token|vault' | tail -3 | cut -c1-200 | tr '\n' '|')"
